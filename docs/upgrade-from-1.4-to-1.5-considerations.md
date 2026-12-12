# Upgrade from 1.4 to 1.5: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift (for example Xogot) and moves from the port of `pi-mono` v1.4.0 to the port of v1.5.2.
**State on 2026-11-13:** the port is complete. PiSwift `17ca49a`, PiSwiftTui `f4b16e4`, MiniTui `30e02a3`. 7,716 tests pass. The iOS builds pass.

Each section says what changed, what you must do, and where the detail is. Reports are in `intake-v1.5.2/orders/`. The other records are `sync-plan.md` (section "v1.5.2 Upgrade Plan"), `follow-ups.md` §21–§23 and `Porting-Guide.md` §7.14–7.16.

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Decide the `cacheWarming` setting for your application | Every host | 2 |
| 2 | Own one `AgentSessionRuntime` and replace sessions only through it | Every host that resumes, forks, imports or starts new sessions | 3 |
| 3 | Call `dispose()` one time for each session and `killTrackedDetachedChildren()` at process end | Every host | 3.3 |
| 4 | Examine the tool behavior changes that the model and the user can see | Every host | 4 |
| 5 | Migrate from the removed durable APIs | Only hosts that use `PiSwiftDurable` | 5 |
| 6 | Read the list of items that are not ported | Every host | 7 |

If your application does not use `PiSwiftDurable`, sections 5 and 6.2 do not apply to you.

## 2. Prompt-cache warming: a decision that costs money

### 2.1 What it is
- Providers such as Anthropic keep the processed prompt in a cache for a short time: 5 minutes by default, 1 hour for the long tier.
- A request that finds its prompt in the cache pays the low cache-read price. A request that arrives after the entry expired pays the full cache-write price for the whole conversation again.
- Each read starts the lifetime again.
- Warming: at 90% of the lifetime, the Agent sends the last request again with an output limit of 1 token. This costs one cache read and starts the lifetime again.
- Each refresh is recorded in the session as a usage entry of the kind `cache_warm`. The user can see the cost.

### 2.2 The setting
The setting is `cacheWarming` in the settings file. It is a setting for each user. A host can set its own value and does not have to change the library.

| Value | Behavior |
|---|---|
| `off` | No warming. |
| `streaming` | Warming only while the agent runs (for example during a tool call that takes 10 minutes). The next request is certain. Limit: 1 hour. This was the Swift default before this upgrade. |
| `idle` | As `streaming`, and also after the run ends, while the Agent waits for the user. Limit: 30 minutes after the last real request. **This is the default now, as upstream.** |

### 2.3 The rule
The Agent sends a refresh only if the expected saving is at least $0.05:

`expected saving = (chance of a next request × cost of a cache miss) − cost of the refresh`

- While the agent runs, the chance is 100%.
- While the Agent is idle, the chance is estimated at 15%.
- A model that has no price data (for example a subscription sign-in) is never warmed.
- An extension can change each decision through the `cache_warming_decision` event.

### 2.4 The cost of `idle`
These prices are examples only: $5 input, $6.25 cache write, $0.50 cache read for each million tokens.

| Conversation size | Cost of a miss | Cost of one refresh | Decision when idle |
|---|---|---|---|
| 100,000 tokens | $0.58 | $0.05 | No refresh (expected saving $0.04) |
| 200,000 tokens | $1.15 | $0.10 | Refresh (expected saving $0.07) |

- At these prices, idle warming starts only above approximately 140,000 tokens.
- With the 5-minute cache, the worst case is 6 refreshes in 30 minutes. For 200,000 tokens this is approximately $0.60 if the user does not come back.
- If the user comes back after 6 minutes, one refresh of $0.10 prevented a miss of $1.15, and the reply starts faster.

### 2.5 What to consider on a mobile host
- With `idle`, the application spends the user's money on requests that the user did not start. The saving occurs in approximately 15% of the cases.
- iOS suspends an application in the background. The timer does not fire. When the application comes back late, the warmer finds that the refresh deadline is missed and stops. It does not send a late request. Thus idle warming operates only while the application stays in the foreground.
- Each refresh is one small network request, approximately every 4.5 minutes with the 5-minute cache.

### 2.6 Recommendation
- The library default stays `idle`, equal to upstream.
- If your application must not send requests that the user did not start, set `cacheWarming` to `streaming` in the settings of the host.
- If you keep `idle`, show the `cache_warm` usage entries to the user. `cacheWarmingStatus()` and `formatCacheWarmingStatus` give the status text.

Sources: `Sources/PiSwiftAI/CacheWarming.swift` (the policy and its constants), `Sources/PiSwiftCodingAgent/Core/CacheWarmer.swift`.

## 3. Session lifecycle: one runtime owns the session

### 3.1 What changed
Upstream replaces the whole session object when the user resumes, forks, imports or starts a new session. The port now has the same owner: `AgentSessionRuntime`. A replacement session gets new settings, model registry, resource loader, tools, extensions, stream function and cache warmer for its own folder.

### 3.2 What you must do
- Create one `AgentSessionRuntime(agentDir:factory:initialSession:)`. Use **the same factory** for the first session and for each replacement. If you build replacements by a different path, they lose parts of your configuration (this defect occurred in our own CLI during the port).
- Install `setRebindSession`. In the handler, bind your view, your subscriptions and your shutdown to the new session. The runtime awaits the handler **before** it sends `session_start` to the extensions.
- Replace a session only through the runtime or through `AgentSession`: `switchSessionRebinding(path)`, `forkAndSwitch(path, into:sessionDir:)`, `newSession`, `fork`, `cloneAtLeaf`, `importFromJsonl`.
- A stored session can point to a folder that does not exist now. Show the user three choices (continue, fork, cancel) and call `continueMissingCwd(path, in:)` or `forkMissingCwd(path, into:sessionDir:)`.
- If a switch fails or the user cancels, the old session stays usable.

### 3.3 Disposal
- Call `dispose()` **one time** for each session. `dispose()` is not idempotent in the library: a second call does the cleanup again. Your lifecycle owner must prevent the second call.
- `dispose()` now also stops a retry, a compaction, a branch summary, a `bash` command and the agent, as upstream.
- `dispose()` no longer stops the shells of other sessions. Call `killTrackedDetachedChildren()` when the process ends.
- Each session replacement and each disposal calls `cleanupSessionResources` for the old session id (Anthropic message threads, the Codex WebSocket cache). Do not keep provider state for an old session id.
- After an OAuth token refresh, wait for `settled()` before the process exits. If you do not, the new token can be lost.
- A branched session in memory now gets a new session id. Before, it used the id of its parent.

Detail: `PT3b-report.md` §5, `CSESS2-report.md`, `sync-plan.md` rows A-THR, C-SESS2, PT3b.

## 4. Changes that the model or the user can see

### 4.1 Tool arguments are validated as upstream
- The new library `PiSwiftSchema` is a full port of upstream's schema library. Tool arguments go through it, with upstream's coercion rules and upstream's error texts.
- The schemas of `bash`, `find`, `grep`, `read` and `write` now have their `required` lists (an older gap). A tool call that does not have a required argument now fails validation. Before, the tool ran and failed later or used a default.
- `grep` with an invalid regular expression is now an error.
- Recorded difference: for the formats `idn-hostname` and `idn-email`, 25 of 46,500 test strings give a different result from Node. The UTS 46 mapping table is not included (user decision, final).

### 4.2 Built-in tools
- `grep`: context lines and line numbers as ripgrep; streamed output.
- `find`, `ls`, `read`: upstream's limits, cancellation and streaming.
- `edit`: line endings and the byte order mark of untouched lines are kept.
- `bash`: the timeout text contains the exit code.
- **Ignore rules (new, PiSwift `17ca49a`).** Upstream uses ripgrep and `fd`, which read ignore files. Before, the native `grep` read no ignore file and `find` read only the `.gitignore` of the search folder. Now the two tools hide the files that these sources ignore: `.gitignore` (in the search folder, in child folders, and in parent folders up to the repository root), `.git/info/exclude`, the global git ignore file, `.ignore`, `.rgignore` (`grep` only), `.fdignore` and the global `fd` ignore file (`find` only).
  - Results for the model change in repositories that have ignore files: build folders and dependencies are not searched.
  - As upstream, `grep` applies the git rules only inside a git repository. `find` applies them outside a repository also.
  - A `grep` call with a `glob` that matches an ignored file searches that file. A file that is named as the search path is always searched.
  - Hidden files are searched. The `.git` folder is searched, as upstream.
  - The global git ignore file is found through `HOME`, `XDG_CONFIG_HOME` and the git configuration. On iOS there is usually none, so there are no global rules.
  - A host that needs a different environment for `grep` passes it in `GrepToolOptions.environment`.
- **Package folders (new).** The two tools now search inside macOS package folders (`.xcodeproj`, `.xcworkspace`, `.playground`, `.bundle`, `.framework`, `.app`), as ripgrep and `fd` do. Before, they did not. The model can now find `project.pbxproj`.
- Proof: 85 cases are compared with the real `rg` program (`node Scripts/tool-fixtures/ignore-matrix.mjs --check`). `fd` was not available on the port machine: the `find` rules are proved by the `fd` documentation and upstream's tests only.
- `find` lists files only. `fd` also lists folders that match. This is an older difference.
- Native differences that stay: the regular expression dialect is ICU (ripgrep uses the Rust dialect); there is no `rg` and no `fd` process, so the tools operate on iOS.

### 4.3 Other
- The system prompt text and the default model table changed as upstream (20 model ids).
- `VERSION` is 1.5.2. The user agent uses `formatUserAgent()` with `swift` as the runtime.
- Mermaid in the TUI: flowcharts and pie charts are drawn. Other diagram types stay as code blocks.
- New in the CLI: `pi auth login` and `pi auth logout` (without Radius), the `externalEditor` setting, `/import`.

## 5. Durable hosts only: breaking changes

Upstream removed these APIs. The port removed them also. There is no compatibility layer.

| Removed | Replacement | Migration table |
|---|---|---|
| `watchEvents`, `DurableAgentEvent` and all event types | The conversation view, `pi.live`, observers | `D4-report.md` |
| `CommittedWatch`, the durable `WatchEnd` | The chord `Watch` (`.value(value:ops:retired:)`; ends `ended`, `aborted`, `failed`) | `CH3-report.md` |
| `subscribeCommits` | `observeCommits` | `CH3-report.md` |
| `retryTask`, parked tasks, the `.restartLimit` blocked state | Restart endings and `continue` runs | `D5a-report.md` |
| `Storage.commit` with one list | `Storage.commit(batches, receive, context) -> CommitResult` | `D2-report.md` |
| `ConversationView.entries` as the full transcript | It is now a bounded window. Use `ConversationTranscript` to page | `D4-report.md` |

Considerations:
- **Custom `Storage` implementations** must implement the batch commit. A commit of several batches must be atomic.
- **Session files.** A v1.5.2 Harness migrates a v1.3.0 or v1.4.0 file when it opens it for writing. An older build cannot open the file after that. Do not let an old build and a new build write the same session. A read-only open does not migrate.
- **Two languages.** A file written by TypeScript v1.5.2 can be continued by Swift, and the reverse, for SQLite and JSONL. The proof is one command (section 8).
- **A run can now end with a reason.** There are ten `runFailure` reasons (for example the turn limit). A run that ended can be continued with `continue`. Show the ending to the user: `DurableRunEnding` has the title, the explanation and the action text.
- **Streaming commits are held** for a short time and stored in groups. Before the application is suspended, call `prepareForSuspension()` (it closes the Harness and waits) and open again later. There is no public call that only stores the held changes.
- **UI-neutral host API.** `PiSwiftCodingAgentDurable` has `openDurablePaged`, `DurableHostView` (transcript rows with stable ids, live state, tasks, endings, notices) and `hostController`. A SwiftUI host reads `hostCurrent()` in the change callback and sends the value to the main actor. `D10-report.md` §5 has the pattern.
- **iOS:** there is no local `bash`. A remote environment needs a custom Harness host.

## 6. Performance

### 6.1 Better
- Streaming a long answer through the durable layer was quadratic: 1 MiB of text went from more than 5 minutes to 2 seconds.
- The file watcher no longer loses changes after a folder appears or is replaced.

### 6.2 Recorded (same as upstream, unless a line says "Swift only")
- To open a JSONL durable session, the whole file is read: 100,000 entries take 3.6 s and 153 MB. Use SQLite for long sessions. With `openDurablePaged`, the transcript memory of the host does not depend on the history length.
- A task ownership chain of depth N settles in O(N²).
- Swift only: a file watcher scan covers the whole watched tree. A write in a tree of 20,000 files takes approximately 0.9 s to report.
- Swift only: the memory storage is approximately 4 µs slower for each sequential commit.
- JSON conversions are recursive. A value that is approximately 230 levels deep can overflow a small stack. Model JSON is limited to 512 levels by the parser. Do not run the Agent on threads with a small stack.

## 7. Not ported

By decision: the Chord v2 store and durable `StoreStorage`, Radius, telemetry recording, `pi-messages`, llama.cpp, the remote environment, managed self-update.

Other differences that a host can see:
- Text of one lone UTF-16 surrogate cannot be stored (Swift `String`).
- The durable host lock is `flock`, not upstream's lock file. Do not let a TypeScript host and a Swift host write the same session at the same time on the strength of the lock.
- Tool search can rank aliased schema objects differently. Unicode word segmentation uses the ICU of the operating system: examine it again for each Apple OS release.
- PiMCPAdapter tool names are different from upstream's MCP extension names. This is kept, because existing sessions use them.
- `pi durable` in the CLI opens SQLite sessions only. JSONL is available through the library.

## 8. How to verify after you upgrade

```
cd PiSwift
export PI_EXTENSION_SDK_PATH="$PWD/.build/out/Products/Debug"
swift build --build-tests
swift test --skip-build --no-parallel --filter 'PiSwiftCodingAgentTests\.'
swift build --triple arm64-apple-ios18.0 --target PiSwiftCodingAgent
node Scripts/durable-fixtures/check-all.mjs      # two-language durable proof; approximately 3 minutes
```

- The last line of `check-all.mjs` must report 0 GAP cells.
- One recorded limit: the JavaScriptCore image test was not run on the iOS simulator. It passes on macOS, and the iOS targets build.
- Some tests are sensitive to machine load (`follow-ups.md` §21 has the list). If one of them fails, run it alone before you look for a defect.

## 9. Checklist

- [ ] The `cacheWarming` value for the application is decided and set (section 2).
- [ ] One `AgentSessionRuntime` with one factory builds every session (section 3.2).
- [ ] `setRebindSession` is installed and binds the UI before `session_start`.
- [ ] The missing-folder choice (continue, fork, cancel) is in the UI.
- [ ] `dispose()` is called one time for each session; `killTrackedDetachedChildren()` is called at process end.
- [ ] The application waits for `settled()` after an OAuth refresh before it exits.
- [ ] Custom tools and prompts are tested against the new argument validation (section 4.1).
- [ ] The effect of the ignore rules and of the package folders on `grep` and `find` results is examined (section 4.2).
- [ ] Durable hosts: the removed APIs are migrated; custom storage implements the batch commit; `prepareForSuspension()` is called before suspension (section 5).
- [ ] Durable hosts: no old build writes a session that a new build opened.
