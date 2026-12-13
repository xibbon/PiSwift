# PiSwiftDurable

> **Experimental.** The API can change without notice between releases.

PiSwiftDurable ports the library core of
[@earendil-works/pi-durable v1.10.0](https://github.com/earendil-works/pi/tree/v1.10.0/packages/durable).
It uses PiSwiftAI for model types, PiSwiftChord for JSON state and observation,
PiSwiftIgnore for file listings, and PiSwiftCodemodeDiscovery for tool discovery.
The package requires macOS 15 or iOS 18. It uses Swift 6 strict concurrency.

## Concepts

- **Harness** opens a Session and runs durable tasks. All writes use atomic commits.
- **Conversation** contains immutable transcript entries. Compare handles by `id`.
- **Document** holds JSON state. A typed token defines scope, history, initial value,
  version, and fork policy. Use Codable, Sendable value types.
- **Task** runs a state machine with a stored checkpoint. A conversation or task owns it.
  Built-in tasks run generation, tools, and compaction.
- **Submission** admits input or a write. `wait` returns its stored outcome.
- **Registry** holds extensions, tools, prompt sections, hooks, wrappers, and tasks.
  Conversations store choices by name. Install extensions again when you reopen storage.

Changes go to storage before observers receive them. A transcript normally contains
`pi.user`, a positional `pi.system` entry, and `pi.assistant`. Tool rounds also add
`pi.tool-result`. Built-in documents include `pi.agent`, `pi.provider`, `pi.live`,
`pi.inbox`, and `pi.usage`.

Calls take a `ChordContext`. `ChordContext.background` does not cancel.
`ChordContextKey` carries typed values. These names replace upstream `Context` and
`ContextKey`. PiSwiftAI already has a public `Context`. This rename is the user's choice.
Cancellation of a submission wait cancels that wait. It does not withdraw the submission.

A backend failure ends the Session. The Session keeps the first cause and rejects later
operations. `Session.closed` and `Harness.closed` return after storage cleanup.
An internal commit observer can fail the Session after the write succeeds. Public listener
errors are reported without undoing the write. Reopen storage to recover pending work.

Use `try` when you call `TaskKind.init`, `TaskDefinition.init`, or `defineTask`.
Handle definition errors when you register a custom task. Task and document kinds
can be empty. A NUL in either kind causes definition to fail. A supplied request ID
or document family key must be nonempty and free of NUL. Omit the request ID if the
submission has none. An invalid identity in a guarded read throws `StorageRequestError`.
Correct the input and use the same Session.

## Upgrade a shared store to live document version 4

Before you upgrade, save a copy of the SQLite database or the complete JSONL directory.
Upgrade every reader and writer of a shared store before the first version 4 write.
A typed read migrates a version 1, 2, or 3 `pi.live` document in memory. A transaction
that opens a draft of the document writes a version 4 base, even if the draft has no edits.
A v1.8 reader that accesses this document through its token gets
`Document <id> (pi.live) has newer version 4 than 3`. Use the saved copy for rollback.

For a pending generation or compaction, read `retry.from` and `retry.at` in harness
clock milliseconds. The first value gives the time when the harness scheduled the
retry. The second gives its deadline. Equal endpoints indicate an unknown start.
Use the deadline to show when the next attempt is due. For new retry values, call
`LiveRetry(from:at:error:)`. The deprecated `init(at:error:)` uses the deadline as
the start, as does a raw decoder that reads an old retry without `from`.

## Quick Start

Use `FakeDurableModels` from PiSwiftDurableTesting for deterministic tests.
A host supplies `DurableModels` for real requests. The core has no global provider registry.
Import Foundation, PiSwiftAI, PiSwiftChord, PiSwiftDurable, and PiSwiftDurableTesting.
Run each body below in an async throwing function. `ReadmeLocalExamplesTests` runs all
code blocks with public imports. The marker names in that file identify each block.
This block uses the chat scenario from upstream example 14.

```swift
let context = ChordContext.background
let models = FakeDurableModels(responses: [.message(fauxAssistantMessage(
    content: [.text(TextContent(text: "Paris."))], timestamp: 1))])
let registry = createRegistry()
try registry.install(Extension(name: "terse", sections: [
    section("preamble", tag: false) { _, _ in "You answer in one word." }
]))
let harness = try await Harness.open(storage: MemoryStorage(),
    options: .init(models: models, registry: registry), context: context)
let root = try await harness.root(options: .init(agent: .init(
    model: .set(.init(provider: "faux", modelId: "faux-1")))), context: context)
let submission = try await root.submit(
    .input(content: .text("Capital of France?")), context: context)
let settled = try await submission.wait(context: context)
if let answer = settled.answer {
    let entry = try await root.commit({ tx in try await tx.entry(answer) }, context: context)
    let messages = try entry?.messages()
    print(messages ?? [])
}
try await harness.close(context: context)
```

`submit` stores the input. Generation prepares the prompt, calls the model service,
and commits the answer. `wait` returns `done` or an unanswered outcome.
The test checks `done` and one model call. Example 14 also checks `Paris.` and entry kinds.
Inside a transaction, call `admit(tx, draft)` on a `Conversation` or
`ConversationHandle`. Release 1.8 removes the `submit(tx, draft)` overload on both types.

## Persist and Resume

`MemoryStorage` keeps data for the life of its instance. Use SQLite or JSONL for restart
persistence. Supply a writable SQLite `path`, plus `models`, `registry`, and `context`.
The test supplies one fake `Hello.` answer. A repeated request ID returns the original submission.

```swift
let options = HarnessOptions(models: models, registry: registry)
let first = try await Harness.open(storage: SqliteStorage.open(path: path),
    options: options, context: context)
let root = try await first.root(options: .init(agent: .init(
    model: .set(.init(provider: "faux", modelId: "faux-1")))), context: context)
let original = try await root.submit(.input(content: .text("Hello"),
    requestId: "greeting-1"), context: context)
_ = try await original.wait(context: context)
try await first.close(context: context)

let reopened = try await Harness.open(storage: SqliteStorage.open(path: path),
    options: options, context: context)
let sameRoot = try await reopened.root(context: context)
try reopened.resume()
let again = try await sameRoot.submit(.input(content: .text("Hello"),
    requestId: "greeting-1"), context: context)
// again.id == original.id: no second input is admitted.
let settled = try await again.wait(context: context)
try await reopened.close(context: context)
```

Pending tasks keep checkpoints and memos on close. Reopen with their extensions installed,
then call `resume`. Submission or waiting also enables scheduling. Example 13 resumes
through tick 5 without duplicate ticks. Examples 24 and 31 check task and tool recovery.
Close the Harness to stop its work and close storage.

`abandonOnRestart` marks work that cannot safely resume. Recovery applies restart marks
before descendants run and records `abortReason: "restart"`. `ownedTasks` lists direct live
task-owned children. `abortOwned` checks ownership, requests abort, and waits for settlement.
Invocation APIs reject calls after that invocation ends. Cancellation and held ownership
keep parent settlement behind the work that must drain.

## Extensions and Tools

Create `registry` with `createRegistry()`. Install this extension before you open the Harness.

```swift
let echo = try ToolRegistration(name: "echo", description: "Return text",
    parameters: ["type": "object", "properties": .object([
        "text": .object(["type": "string"])
    ]), "required": .array(["text"])], replay: .safe) { args, _, _ in
        ToolExecutionResult(output: [.text(TextContent(
            text: args["text"]?.stringValue ?? ""))])
    }
try registry.install(Extension(name: "echo", tools: [echo]))
```

The Harness validates arguments before execution. A safe tool can run again after an
interrupted execute phase. Declare safe replay only if the work can repeat safely.
An unsafe interrupted call becomes an interrupted tool result. Tools can use their bound
API for commits, memos, owned tasks, output, details, models, and the host environment.
An extension can also supply `sections`, `hooks`, `wraps`, and `tasks`.
A tool can set `ToolRegistration.namespace`. It takes precedence over the extension namespace.
Use a nonempty key for an untagged prompt section. A tagged section uses the tag-name rules.
Replacement keeps an extension's position. A running call keeps its selected code.
The next call uses the new code (example 31).

A hook can start an installed extension task, including one with a `pi.` name.
The Harness protects its three built-in tasks (`pi.generation`, `pi.tool`, and
`pi.compaction`). If some requests fail, the Harness still starts the valid tasks.
By convention, pi core uses the `pi.` prefix for tasks, documents, entries, and
memos. Core plugins use `pi.<plugin>.<name>`. Use your own prefix for application
names. Hooks share the calling task's memo namespace, which includes signal
memos named `pi.signal.<signal name>/<key>`.

Tool model v2 uses `output` for execution output. Transcript messages still use `content`.
A tool can also return a structured program value, diagnostics, and details. These fields
have separate roles. A schema-free tool can supply text output without a structured value.
Stored legacy calls can migrate when their task resumes.

A tool can use `executeTool` for nested calls. An explicit key reuses a call only for the
same tool and equal arguments. Cancelling a result wait does not cancel its child.
Nested results have no transcript entry. Events and live state identify each call and
its parent by task ID. An invocation cannot use its API after it ends. Settlement stops
remaining owned nested work and waits for it. Safe callers can reattach after restart.
Unsafe callers abandon owned work by default; an explicit restart policy can override this.

Deferred tools are not offered to the model by default. The enabled filter applies first.
`modelTools` narrows model offers; it cannot enable a disabled tool. Nested access is
separate. Install `tool_search` explicitly to find deferred tools and load their declarations
through `control.addTools`. Search does not expose disabled or nested-only tools.

Busy input defaults to a follow-up. `.steer` joins after the tool round.
`.reject` rejects busy admission. Writes append without a model call. Example 20 checks
steering, follow-ups, and queued withdrawal. Tasks can wait for children with `.failFast`
or `.allSettled`. Example 24 checks fail-fast, abort propagation, and restart.

An input defaults to `pi.user` with no data. Supply an `InputEntry` to set a nonempty
kind and optional data. The queue retains both. Input content supplies the user
message. Reuse of a built-in entry kind can give that input special treatment on replay
or display. Display-only writes can settle during busy work, except behind a queued
reset. Live state retains the latest compaction failure. A failed blocking compaction stops
generation. Only a produced summary clears the retained failure. The durable summary
serializer omits thinking; stored assistant messages keep it.

## Watching

A watch starts with its current value. `start` receives later committed frames.
It does not send the initial value again. Supply `root` and `context` from an open Harness.
Import Synchronization for `Mutex`.

```swift
let observed = Mutex<[ConversationView]>([])
let watch = try await root.watch(context: context)
let initial = watch.value
try watch.start { call, _ in
    guard case .value(let value, let ops, _) = call else { return }
    // A UI can render value. A remote observer can apply the operations.
    observed.withLock { $0.append(value) }
    print(ops.count)
}
```

Call `await watch.stop()` when observation ends. Callbacks are async, Sendable, and serial
for each watch. Pending operations are folded into one callback with the newest value.
More than 10,000 pending operations become a root replacement.

For a low-level `Observation`, keep `let stop = observation.detach` if you only
need to unsubscribe. The closure holds the subscription guard. After the observer
advances, dropping the observation and other copies releases the first value.
Call `stop()` or `observation.detach()` to unsubscribe. A conversation observer
that attaches while the last observer leaves receives the current configuration.
Use `try Delta.opAt(path, op)` to place a local operation under a nonempty path.
The result is a `Delta.Op` that you can apply to the larger value.

A conversation watch starts with the newest 50 transcript entries. Its window grows to
100 entries, then drops the oldest entries to keep 50. `before` identifies the entry
before the window. Use `ConversationTranscript` to merge windows, load earlier entries,
and fill gaps. Use `Conversation.context` for the model context.

Replay the system messages in context order. During preparation, the Harness
compares the rendered sections and offered tool declarations with their stored
values. It sends all changes in one `pi.system` entry. A changed section keeps
its position. A null removes a section. New sections and sections that return
after removal go at the end. Tool removals precede additions. New and changed
tools go at the end. A change of order alone produces no entry, including on
the first preparation of a saved v1.8 conversation.

After a head cut with no later system entry, the Harness writes one full baseline
in agent order. Its edits omit each retained `pi.system` entry from model context.
This also applies when the values match or the new baseline is empty. For manual
preparation, append the result of `planSystemEntry` only when it has a value.
The deprecated `planSystemEntries` functions return zero or one draft.

Use deterministic section renderers. Each change costs tokens. Providers that
accept positional system messages can reuse the prefix before a section change.
A provider that folds the change into the leading prompt can lose that cache
hit. A change to the top-level tool list can also change the cached prefix.

Render live progress from `pi.live`, queued input from `pi.inbox`, agent settings from
`pi.agent`, and usage from `pi.usage`. Task-graph watches supply task state. Use
`Submission.wait` for a submission's exact outcome.

## Storage

| Backend | Persistence | Tests |
| --- | --- | --- |
| `MemoryStorage` | In memory | Integration and storage conformance |
| `SqliteStorage.open(path:)` | SQLite file, or `:memory:` | Reopen, recovery, migration, conformance |
| `JsonlStorage.open(directory:)` | Recoverable JSONL files | Reopen, recovery, conformance, TypeScript replay |
| Custom `DurableStorage` | Host-defined | Reusable storage conformance cases |

Give each writable store one owner and serialize its commits through Session.
A read-only JSONL viewer can open the directory while its owner writes.
JSONL has no cross-process writer lock.
Preparation alone does not reserve a future commit. SQLite uses the Apple SDK library
and requires SQLite 3.37 or later. Swift and TypeScript use schema 3.
JSONL shares the valid format-1 files with TypeScript. JSON text bytes can differ.
It holds full state in memory and replays `main.jsonl` on open. A writable open can repair file tails.

### Upgrade a SQLite database

1. Stop all readers and writers that share the file. Close their connections and
   keep a consistent copy of the database before the first 1.8 open.
2. Upgrade all Swift and TypeScript hosts that use the namespace. Keep the same
   table prefix. Let one upgraded host open the database with a writable file and
   directory. Even a read-only Harness opens SQLite before it applies the viewer setting.
3. Resume the other upgraded hosts after the open succeeds. Each namespace migrates
   on its own first open. Version 1.7 rejects schema 3. To roll back, stop all
   hosts and restore the pre-upgrade copy. Account for writes made since the copy.

Migration refuses a legacy indexed string that contains an encoded NUL or lone
surrogate and rolls back the transaction. Use the old version to remove or rename
the affected identities and update their associated records before you retry.
In SQL queries, bind task kinds, request IDs, document kinds and keys as plain
TEXT. An absent request ID is SQL NULL. A singleton has an empty key and
`family = 0`. Record payloads still use JSON.

### JSONL publication

Supply a fresh writable `sessionDirectory` and `context` for this storage example.

```swift
let storage = try await JsonlStorage.open(directory: sessionDirectory,
    options: .init(fsync: true), context: context)
let rootID = rootConversationID
let result = try await storage.commit([[.conversation(value: ConversationRecord(id: rootID))]],
    receive: { _, _ in }, context: context)
if case .refused(_, let error) = result { throw error }
try await storage.close(context: context)
let reopened = try await JsonlStorage.open(directory: sessionDirectory, context: context)
let saved = try await reopened.conversation(rootID, context: context)
try await reopened.close(context: context)
```

With `fsync: true`, writable open flushes the parent of each directory it creates,
appends zero bytes to `main.jsonl` even if it exists, then flushes the store directory.
A commit appends the sidecar records and flushes each touched sidecar file.
If any touched name is new or needs confirmation after reclamation, the store
flushes its directory once. Only then does it append the commit markers to `main.jsonl`.
Close and reopen the store after a directory flush fails during publication.
Recovery discards unconfirmed records. The default is `fsync: false`.
A read-only JSONL open performs no writes or flushes.

A main-file flush authorizes destructive reclamation. An ordinary commit can lose
its acknowledged tail marker after a power failure. Custom backends return
`.stored(count)` or `.refused(stored: count, error: error)` from `commit`.
The count is the number of accepted batches. Release 1.8 removes
`CommitResult.init(stored:refused:)`. Use `storageConformanceCases` from
PiSwiftDurableTesting to check a custom backend.

`SqliteStorage.open(path:prefix:)` selects a table namespace. Nil keeps the existing names.
The prefix goes directly before each application table and explicit index name. A different
prefix selects separate records and counters in the same file.
Stored IDs survive reopen. IDs that were only minted need not survive reopen.

`documentRetentionMs` controls the document memory cache, not stored data or context retention.
The default is ten minutes. Zero permits prompt removal of idle cache entries. Infinity
keeps them. Observers pin the stored document incarnation until they detach. Cache removal
does not retire a document. Ended task payloads can also leave memory and reload when needed;
ownership, cancellation, wait-cycle checks, and busy scope rules still apply.

## Coding Tools

Install `CodingTools` to offer `read`, `write`, `edit`, and `bash`.
The extension is not installed by default. Each call uses its conversation's environment.
Supply `models` and a writable `projectDirectory`. The test supplies a fake edit call
and a `notes.txt` file that contains `hello world\n`.

```swift
let registry = createRegistry()
try registry.install(try CodingTools)
let harness = try await Harness.open(storage: MemoryStorage(),
    options: .init(models: models, registry: registry,
        env: { target, _ in LocalExecutionEnv(cwd: target.cwd ?? projectDirectory) }),
    context: .background)
let root = try await harness.root(options: .init(agent: .init(
    model: .set(.init(provider: "faux", modelId: "faux-1")),
    cwd: .set(projectDirectory))), context: .background)
let submission = try await root.submit(
    .input(content: .text("Edit notes.txt: replace world with durable.")),
    context: .background)
let settled = try await submission.wait(context: .background)
try await harness.close(context: .background)
```

`read` uses bounded memory and reports truncation and continuation diagnostics.
PNG, JPEG, GIF, and WebP files can return image blocks within model limits. Without a
processor, unknown or excessive dimensions and excessive encoded size give `unsupported_image`.
Pass `NativeImageProcessor()` to `createReadTool(images:)` or `createCodingTools(images:)`
to enable conversion and resizing. `CodingTools` has no processor by default.
The stored result keeps the image block. A text-only model sees a placeholder
on its request. `details.imageUnsupportedByModel` identifies that model for a UI.

The native processor uses ImageIO and CoreGraphics. It returns the original bytes
only if they decode, match the declared inline type, are upright, and fit the limits.
Otherwise it encodes the first frame to fit, or omits the image if preparation fails.
For example, a small BMP declared as WebP can become PNG. JPEG bytes declared as PNG
can also become PNG. Only the first example sets `convertedFrom`, because the field
records a change from the supplied MIME type to the output type. A fitting APNG
declared as PNG becomes a static PNG without a conversion note. JPEG-LS also needs
successful conversion. The image fitting helpers check the bytes before calling
the processor and can correct the supplied type first. Encoded bytes,
resampling, codec acceptance, and dimensions under a tight byte limit can differ.
Cancellation checks run around codec calls; a codec call cannot stop midway. `write` keeps the supplied content.
`edit` matches replacements against the original file. It rejects missing, duplicate,
and overlapping targets. Details contain a display diff, a unified patch, and the first
changed line. It preserves BOM and uniform CRLF. Upstream and Swift normalize mixed
line endings to the first detected style. Unchanged fuzzy-match lines keep their text.

`bash` streams raw output. The Harness keeps its tail. The environment saves full output
to a spill file when needed. The host owns spill files. On iOS, LocalExecutionEnv returns
`shellUnavailable`. The Harness converts this to an error result. A mobile host can
select only the three file tools on an open `root`:

```swift
try await root.configure(change: .init(tools: .set(.exact([
    createReadTool(), createWriteTool(), createEditTool()
]))), context: .background)
```

Factories and `CodingTools` throw because construction checks their schemas.
`BashToolOptions.prepare` returns a `BashExecution` value. It sets command, cwd,
environment variables, and inheritance for that call. Mutations of one canonical path
in one environment ID run in order. This queue does not lock out shell commands or other processes.

A later same-name tool replaces an earlier tool. `wrapTool` decorates the selected tool.
This checked block uses `commandPrefix` to activate a virtual environment. It records
elapsed time for the selected bash. Supply `registry` and import Synchronization.

```swift
let venv = Extension(name: "venv", tools: [try createBashTool(options: .init(
    commandPrefix: "source .venv/bin/activate"))])
let durations = Mutex<[Duration]>([])
let timing = Extension(name: "timing", wraps: [wrapTool(try createBashTool()) { bash in
    var wrapped = bash
    wrapped.execute = { args, api, context in
        let start = ContinuousClock.now
        defer { durations.withLock { $0.append(start.duration(to: .now)) } }
        return try await bash.execute(args, api, context)
    }
    return wrapped
}])
try registry.install(venv)
try registry.install(timing)
```

## Environment

`HarnessOptions.env` builds an `ExecutionEnv` for each tool call, prompt section, or
`runtime.env()` call. It receives the conversation ID, agent cwd, and committed reads.
The Coding Tools block constructs LocalExecutionEnv from each conversation's cwd.
A fresh object per use is valid. Equal environment IDs must see the same files at the
same paths. All LocalExecutionEnv instances have ID `local`. Custom containers need
distinct IDs if they see different files. A missing or failed environment gives tools an error result.

Hosts can use the environment directly. Readers and watchers belong to the caller.
Close each handle when finished. `.argv` runs a program without shell parsing.
This block requires macOS and a writable `projectDirectory`:

```swift
let env = LocalExecutionEnv(cwd: projectDirectory)
let output = Mutex("")
let result = await env.exec(.argv(["/usr/bin/printf", "%s", "literal $text"]),
    options: .init(timeout: .seconds(3), onOutput: { text, _, info in
        if info.stream == .stdout { output.withLock { $0 += text } }
    }), context: .background)
await env.cleanup(context: .background)
```

Abort a command's ChordContext to stop that command. `cleanup` stops active local processes.
It does not close caller-owned handles or delete temporary directories and spill files.
iOS has local file operations and polling watches. It has no local shell.

Implement `flushDir(_:context:)` in each custom `FileSystem` or `ExecutionEnv`.
Flush the entries of one directory. Forward the call in adapters and propagate
cancellation or failure. Return `.notSupported` if the environment cannot sync
directory entries. The local implementation opens the directory with
`O_RDONLY | O_DIRECTORY`, calls `fsync`, and closes the descriptor.

Custom hosts can run `envConformanceCases` from PiSwiftDurableTesting. Supply a fresh,
empty, writable cwd for every case. Select the capabilities your host supports.
This runnable block selects nine cases, including directory sync.
Enable `exec`, `watch`, `symlinks`, and `listFiles`
for the complete suite. Symlink cases also require a `makeSymlink` callback.

```swift
let cases = envConformanceCases(capabilities: .init(exec: false, symlinks: false, watch: false)) { use in
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let env = LocalExecutionEnv(cwd: directory.path)
    do {
        try await use(env)
        await env.cleanup(context: .background)
    } catch {
        await env.cleanup(context: .background)
        throw error
    }
}
for testCase in cases { try await testCase.run() }
```

## Listings and Codemode

`FileSystem.listFiles` has an optional capability contract and reusable conformance cases.
Listings use relative paths, depth-first parent-first order, and byte-ordered sibling names.
The default limits are 50,000 entries, 4,194,304 bytes, and 10,000 milliseconds.
`LocalExecutionEnv` supports bounded traversal and Git ignore rules in work trees.
Enable listing conformance cases for environments that implement this operation.
The upstream optional `FileSystem.openFileSearch` API is deferred.

Codemode requires an injected `CodemodeSandbox` and explicit extension installation.
It journals results before delivery, checks calls during replay, and commits successful
store writes with the final result. Supply model services if model globals are enabled.
The deterministic sandbox in the testing module is a scripted test fake. It does not run
JavaScript. `PiSwiftDurableJSC` supplies `JSCCodemodeSandbox` for JavaScriptCore.
Resume live work with the matching engine fingerprint. Module version 3 rejects
unfinished version 2 scripts before it starts the sandbox.

Declare a `ToolNamespace` with `pending: true` on the extension before its tools arrive.
Use `namespace` for one group or `namespaces` for several. The first declaration wins.
The section lists an empty pending group as connecting. A script can already call
`tools.Docs.Search(...)` for `docs__search`. Install the updated extension with the tools
and clear `pending` when registration ends, including after a connection failure.
A missing tool waits up to one minute while its namespace is pending.

The start record fixes the tool declarations and pending names. Custom sandboxes must
pass those names to the script engine. Each live `api()` lookup reads the agent for the current task phase.
A registry change can wake a nested call while that agent still has the earlier catalog.
After restart, a new lookup can see newly installed tools. Replay uses the saved answer
for each previous lookup.

When a nested tool without a structured result schema reports `truncated`, codemode
adds a `nested_output_truncated` warning to the outer result. The script receives
its usual value. The model receives a separate `<harness>` block with `[warn]` lines.
Codemode selects up to five affected calls with the lowest call IDs and reports them
in ID order. Each warning names the tool as the script sees it and includes the spill
notice if the tool supplied one. If more calls were affected, a final warning gives
their count. A cut preview from a structured tool does not trigger this warning.
Hosts can read `ToolExecutionResult.diagnostics` or the `pi.tool-result` entry.
Saved results retain the warnings across replay. Older results can omit diagnostics.

## Swift Differences and Scope

- Typed IDs, enums, optionals, errors, and Codable/Sendable values replace TypeScript
  brands, unions, `undefined`, and dynamic casts. Some bad inputs fail at decoding.
  IDs and sequences stay within the JavaScript safe integer range.
- Chord drafts use explicit JSONDraft methods. Swift values replace proxy,
  freeze/clone, and object-identity rules. Equal document values can be silent.
  Tool content mutation counts as replacement for retained-content tracking.
- Swift String cannot hold lone UTF-16 surrogates. JSON rejects them.
  A compaction cut through a surrogate pair uses a replacement character.
  Integer arguments omit JavaScript coercion and sparse arrays.
- Observation callbacks are async and serial per watch. Different subscribers can
  run together. Source forwarding is synchronous. Default observation error handling
  ignores errors. Disposal does not throw.
- Contexts are values. Keys have object identity. Cancellation reasons are Swift Error
  values. Abort listeners have separate tokens. Late listeners do not run.
  Swift task cancellation bridges to Chord cancellation where the Harness supports it.
- Tool schemas are explicit JSON. Typed `defineTool` decodes arguments.
  Metadata is separate from tools. Hooks follow the declared upstream API.
  Bash preparation returns a value instead of changing a shared object.
- Models and live settings are injected services. Fakes are per instance.
  File and command failures use Result values. POSIX error text can differ from Node.
  File timestamps drop sub-millisecond precision. Pre-abort rejects zero-line reads.
  AI estimation and validation retain the port's JSON formatting and error text.
  Copy/session errors omit JavaScript cause chains. Snapshot decoding has typed errors.
- Timeouts use Duration. Positive deadlines below one nanosecond use one nanosecond.
  Sub-attosecond seconds can round to zero and fail validation. Node timer rounding differs.
- Local file-content flush uses F_FULLFSYNC with an unsupported-operation fsync fallback.
  macOS watches use scoped FSEvents and snapshots. Native failure selects polling.
  iOS always uses polling. macOS shell collection uses kqueue, POSIX spawn, and secure
  spill creation. The host owns spills. Local execution reports all output chunks.
- The JSONL operation gate stays held across suspended I/O and includes reads and close.
  It protects one storage instance. Typed decoding can reject corrupt state sooner.
  Edit normalization of mixed line endings is shared upstream behavior.
- This library has no CLI or TUI code. PowerShell and Windows process support are outside scope.

Upstream examples 00–31 have Swift integration tests with assertions for the library
scenarios. Example 16 requires `PI_DURABLE_REAL_MODEL=1` and `OPENAI_API_KEY`.
Examples 18 and 19 retain their library print and event scenarios without CLI executables.
Most tests use fake models and temporary directories. The compile-only spec-usage test
checks public Swift API shapes and marks TypeScript-only forms.

The [v1.10.0 spec](https://github.com/earendil-works/pi/blob/v1.10.0/packages/durable/docs/spec.md)
is the current upstream reference. This README describes the tested Swift surface.
Use the [v1.8.0 spec](https://github.com/earendil-works/pi/blob/v1.8.0/packages/durable/docs/spec.md)
for the earlier release's behavior.
