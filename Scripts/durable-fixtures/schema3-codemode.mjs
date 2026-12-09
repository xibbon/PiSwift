// Drive the tagged codemode tool with two deterministic VM host calls. Keep the
// VM deliveries distinct from the diagnostics that the Harness shows to the model.
import assert from 'node:assert/strict';

const code = 'return [await tools.first({}), await tools.second({})]';
const names = ['first', 'second'];
const runKind = 'pi.codemode.run';
const journalKind = 'pi.codemode.journal';
const nestedKind = 'pi.tool.nested-call';

function sandbox(deliveries) {
  return { start(_code, options) {
    assert.equal(_code, code);
    const { promise, resolve } = Promise.withResolvers();
    const issue = id => options.onCall({ id, target: 'tool', name: names[id - 1], args: {} });
    queueMicrotask(() => {
      options.onStarted('schema3-fixture');
      issue(1);
      options.onIdle(0, 1);
    });
    return { result: promise, finished: false, deliver(seq, _at, id, outcome) {
      assert.deepEqual(outcome, { ok: true, value: names[id - 1] + '\n' });
      deliveries.push(outcome.value);
      if (id === 1) {
        issue(2);
        options.onIdle(seq, 2);
      } else {
        this.finished = true;
        resolve({ ok: true, value: deliveries, output: [], calls: [], storeWrites: { set: {}, delete: [] } });
      }
    } };
  } };
}

// Capture the tagged documents while they are still live. They retire with the outer task.
export async function codemodeDocuments(source, current) {
  const { BACKGROUND_CONTEXT: ctx, withAbortSignal } = await source.import('packages/chord/src/context/index.ts');
  const { Harness } = await source.import('packages/durable/src/harness/harness.ts');
  const { createRegistry } = await source.import('packages/durable/src/harness/registry.ts');
  const { MemoryStorage } = await source.import('packages/durable/src/storage/memory.ts');
  const { createModels } = await source.import('packages/ai/src/models.ts');
  const { fauxProvider, fauxAssistantMessage, fauxText, fauxToolCall } =
    await source.import('packages/ai/src/providers/faux.ts');
  const { createCodemodeTool } = await source.import('packages/durable/src/codemode/codemode.ts');
  const { obj } = await source.import('packages/schema/src/index.ts');
  const store = new MemoryStorage();
  const docs = new Map();
  const tracked = new Set();
  let interrupted;
  const writes = [];
  let interruptedWrites, terminalWrites;
  const commit = store.commit.bind(store);
  store.commit = async (batches, receive, context) => {
    const result = await commit(batches, receive, context);
    writes.push(...structuredClone(batches));
    for (const batch of batches) for (const write of batch) {
      if (write.type === 'document.create' && [runKind, journalKind, nestedKind].includes(write.record.kind)) {
        tracked.add(write.record.id);
      }
    }
    for (const id of tracked) {
      const doc = await store.document(id, 'current', ctx);
      if (doc) docs.set(id, structuredClone(doc));
    }
    const state = [...docs.values()];
    if (!interrupted && !state.find(d => d.record.kind === runKind)?.value.result &&
        state.find(d => d.record.kind === journalKind)?.value.entries.length === 2) {
      interrupted = structuredClone(state);
      interruptedWrites = writes.slice();
    }
    if (!terminalWrites && state.find(d => d.record.kind === runKind)?.value.result) terminalWrites = writes.slice();
    return result;
  };
  const delivered = [];
  const registry = createRegistry();
  const tools = names.map(name => ({ name, parameters: obj({}), description: name,
    replay: 'safe', outputLimits: { maxLines: 1 }, execute: async () => ({
      output: [{ type: 'text', text: name + '\ntail' }],
      diagnostics: [{ severity: 'info', code: 'full_output', message: 'Full output: /' + name }],
    }) }));
  registry.install({ name: 'schema3-fixture', tools: [createCodemodeTool({ sandbox: sandbox(delivered) }), ...tools] });
  const faux = fauxProvider(), models = createModels();
  models.setProvider(faux.provider);
  const harness = await Harness.open(store, { models, registry, now: () => 1_000 }, ctx);
  try {
    faux.setResponses([fauxAssistantMessage([fauxToolCall('codemode', { code }, { id: 'schema3-calls' })],
      { stopReason: 'toolUse' }), fauxAssistantMessage([fauxText('done')])]);
    const root = await harness.root(ctx, { agent: { model: { provider: 'faux', modelId: 'faux-1' } } });
    const deadline = withAbortSignal(AbortSignal.timeout(10_000), ctx);
    const settled = await (await root.submit({ type: 'input', content: 'call both tools' }, deadline)).wait(deadline);
    assert.equal(settled.status, 'done');
    await root.waitForIdle(deadline);
    assert.deepEqual(delivered, ['first\n', 'second\n']);
    const captured = [...docs.values()];
    const result = captured.find(d => d.record.kind === runKind).value.result;
    if (current) assert.deepEqual(result.diagnostics, names.map(name => ({
      severity: 'warn', code: 'nested_output_truncated',
      message: `tools.${name}: Output truncated to its beginning: 1 lines, 4 bytes dropped\nFull output: /${name}`,
    })));
    else assert.equal('diagnostics' in result, false);
    assert.equal(captured.filter(d => d.record.kind === nestedKind && d.value.result).length, 2);
    assert.ok(interrupted);
    return { terminal: captured, interrupted, expected: result, terminalWrites, interruptedWrites };
  } finally { await harness.close(ctx); }
}

// Replay a persisted journal and attach each VM call to its tagged keyed result.
// Reading an already-decided run must return without starting the VM.
export async function replayCodemode(source, captured, expected) {
  const { BACKGROUND_CONTEXT: ctx } = await source.import('packages/chord/src/context/index.ts');
  const { createCodemodeTool } = await source.import('packages/durable/src/codemode/codemode.ts');
  const find = kind => structuredClone(captured.find(d => d.record.kind === kind).value);
  const run = find(runKind), journal = find(journalKind), delivered = [];
  const values = new Map([[runKind, run], [journalKind, journal]]);
  const api = { taskId: 1, conversationId: 1, now: () => 1_000,
    agent: () => ({ extensions: [], callable: [] }),
    commit: operation => operation({ doc: definition => values.get(definition.definition.kind) }),
    executeTool: async (name, args, _ctx, { key }) => {
      assert.equal(name, names[Number(key.slice(1)) - 1]);
      assert.deepEqual(args, {});
      return captured.find(d => d.record.kind === nestedKind && d.record.key === key).value.result;
    } };
  const tool = createCodemodeTool({ sandbox: sandbox(delivered) });
  const decided = run.result !== undefined;
  assert.deepEqual(await tool.execute({ code }, api, ctx), expected);
  assert.deepEqual(delivered, decided ? [] : ['first\n', 'second\n']);
}

// Resume the Swift outer task in the tagged Harness. The two keyed tasks have settled.
export async function resumeSwiftCodemode(source, store, stage, expected) {
  const { BACKGROUND_CONTEXT: ctx, withAbortSignal } = await source.import('packages/chord/src/context/index.ts');
  const { Harness } = await source.import('packages/durable/src/harness/harness.ts');
  const { createRegistry } = await source.import('packages/durable/src/harness/registry.ts');
  const { createCodemodeTool } = await source.import('packages/durable/src/codemode/codemode.ts');
  const { createModels } = await source.import('packages/ai/src/models.ts');
  const { fauxProvider, fauxAssistantMessage, fauxText } = await source.import('packages/ai/src/providers/faux.ts');
  const { obj } = await source.import('packages/schema/src/index.ts');
  const delivered = [], results = [], calls = [];
  const tool = createCodemodeTool({ sandbox: sandbox(delivered) });
  const registry = createRegistry();
  registry.install({ name: 'schema3-fixture', tools: [{ ...tool, execute: async (...args) => {
    const result = await tool.execute(...args);
    results.push(result);
    return result;
  } }, ...names.map(name => ({ name, description: name, parameters: obj({}), replay: 'safe',
    execute: async () => { calls.push(name); throw new Error('Reexecuted ' + name); } }))] });
  const faux = fauxProvider(), models = createModels();
  models.setProvider(faux.provider);
  faux.setResponses([fauxAssistantMessage([fauxText('done')])]);
  const harness = await Harness.open(store, { registry, models, now: () => 1_000 }, ctx);
  try {
    harness.resume();
    await harness.waitForIdle(withAbortSignal(AbortSignal.timeout(10_000), ctx));
    assert.equal(results.length, 1);
    assert.equal(results[0].isError, expected.isError);
    assert.deepEqual(results[0].diagnostics, expected.diagnostics);
    assert.deepEqual(results[0].output, expected.output);
    assert.deepEqual(delivered, stage === 'interrupted' ? ['first\n', 'second\n'] : []);
    assert.deepEqual(calls, []);
  } finally { await harness.close(ctx); }
}
